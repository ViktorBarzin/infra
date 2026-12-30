# =============================================================================
# Authentik Stack — Identity provider (SSO)
# =============================================================================

variable "tls_secret_name" { type = string }
variable "postgresql_host" { type = string }

# pgbouncer's config file and env carry the database password in normal
# arguments, so the state keeps that one field (a Residual secret until
# pgbouncer reads it from a Secret, ADR-0046). kv_field reads it alone, not the
# rest of secret/platform. The goauthentik and pgbouncer-auth Secrets come
# from ExternalSecrets (modules/authentik).
module "authentik_postgres_password" {
  source = "../../modules/vault/kv_field"
  path   = "platform"
  field  = "authentik_postgres_password"
}

# The one place the authentik namespace's restart group is chosen: a hub
# (ADR-0068), so its pods run at critical-hub.
locals {
  rg = local.restart_groups.critical_hub
}

module "authentik" {
  source            = "./modules/authentik"
  tier              = local.tiers.cluster
  restart_group     = local.rg
  tls_secret_name   = var.tls_secret_name
  postgresql_host   = var.postgresql_host
  postgres_password = sensitive(module.authentik_postgres_password.value)
  extra_values      = [local.worker_loop_values]
}

# Authentik's own in-cluster address for Cloud's App pods (Cloud spec
# 002-app-sign-in, infra item 6; modules/authentik/sign-in-address.tf).
output "sign_in" {
  value = module.authentik.sign_in
}
