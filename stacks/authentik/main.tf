# =============================================================================
# Authentik Stack — Identity provider (SSO)
# =============================================================================

variable "tls_secret_name" { type = string }

# secret/platform is read once, in rights-groups.tf: k8s_users drives a
# for_each there, so that read cannot be ephemeral, and these values come from
# the same read (Residual secrets until k8s_users has its own path, ADR-0046).
locals {
  homepage_credentials = jsondecode(data.vault_kv_secret_v2.platform.data["homepage_credentials"])
}

module "authentik" {
  source            = "./modules/authentik"
  tier              = local.tiers.cluster
  tls_secret_name   = var.tls_secret_name
  secret_key        = data.vault_kv_secret_v2.platform.data["authentik_secret_key"]
  postgres_password = data.vault_kv_secret_v2.platform.data["authentik_postgres_password"]
  homepage_token    = try(local.homepage_credentials["authentik"]["token"], "")
}
