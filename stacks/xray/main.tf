variable "tls_secret_name" { type = string }

# The Reality clients, private key and short ids stay in Vault
# (secret/platform xray_reality_*). An ExternalSecret renders config.json, so
# this stack's state holds no value (ADR-0046).
module "xray" {
  source          = "./modules/xray"
  tls_secret_name = var.tls_secret_name
  tier            = local.tiers.core
  restart_group   = local.restart_groups.critical
}
