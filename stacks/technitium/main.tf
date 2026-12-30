variable "tls_secret_name" { type = string }
variable "nfs_server" { type = string } # passed by config.tfvars, unused after NFS removal
variable "mysql_host" { type = string }
variable "postgresql_host" { type = string }
variable "cloudflare_zone_id" { type = string }
variable "public_ip" { type = string }
variable "public_ipv6" { type = string }

# Credentials stay in Vault (secret/platform technitium_*, the CNPG root
# password, and secret/viktor kea_ddns_tsig_secret, which lives with the other
# personal secrets: docs/runbooks/opnsense-unbound.md, "Kea DHCP-DDNS TSIG").
# ExternalSecrets copy them into the namespace, so this state holds no value
# from Vault (ADR-0046).
module "technitium" {
  source          = "./modules/technitium"
  tls_secret_name = var.tls_secret_name
  mysql_host      = var.mysql_host
  postgresql_host = var.postgresql_host
  tier            = local.tiers.core
  restart_group   = local.restart_groups.critical

  cloudflare_zone_id            = var.cloudflare_zone_id
  public_ip                     = var.public_ip
  public_ipv6                   = var.public_ipv6
  internal_view_cloudflare_path = vault_kv_secret_v2.internal_view_cloudflare.name
}

# ESO adopted the Secrets technitium-api and technitium-dynamic-updates on
# 2026-12-07 with the same values; the old resources only leave the state.
removed {
  from = module.technitium.kubernetes_secret_v1.technitium_api
  lifecycle {
    destroy = false
  }
}

removed {
  from = module.technitium.kubernetes_secret_v1.dynamic_updates
  lifecycle {
    destroy = false
  }
}
