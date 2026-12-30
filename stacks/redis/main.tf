variable "tls_secret_name" { type = string }
variable "nfs_server" { type = string }

module "redis" {
  source          = "./modules/redis"
  tls_secret_name = var.tls_secret_name
  nfs_server      = var.nfs_server
  tier            = local.tiers.cluster
  restart_group   = local.restart_groups.critical
}

# ADR-0046: the passwords moved to write-only Vault writes and the two
# Secrets to ExternalSecrets that adopted them. Forget the old resources
# without deleting the live Secrets.
removed {
  from = module.redis.random_password.redis_acl
  lifecycle {
    destroy = false
  }
}

removed {
  from = module.redis.random_password.redis_default
  lifecycle {
    destroy = false
  }
}

removed {
  from = module.redis.kubernetes_secret.redis_acl_seed
  lifecycle {
    destroy = false
  }
}

removed {
  from = module.redis.kubernetes_secret.redis_infra_users
  lifecycle {
    destroy = false
  }
}
